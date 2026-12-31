"""Baked surface properties over a raster, restated as OpenPBR inputs and exchanged as OpenEXR."""

from collections import Counter
from collections.abc import Callable, Container, Generator, Iterable, Mapping
from contextlib import ExitStack
from functools import partial
from itertools import chain
import math
from pathlib import Path
from types import MappingProxyType
from typing import Final, Self

from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
from scipy.ndimage import distance_transform_edt
from typing_extensions import TypeForm

from rasm.rasters.files.images import BandFile
from rasm.rasters.files.multilayer import Layer, Multilayer
from rasm.rasters.frames import slope, unit_vectors
from rasm.records.faults import combined, completed, Fault, Outcome, Reason
from rasm.records.progress import portion, run_steps
from rasm.textures.materials.listing import Channel, Listing, packaged_listing, Plane

# --- [VALUES] ---------------------------------------------------------------------------

COVERAGE: Final = "coverage"

PITCH: Final = "material:texel-meters"
ADDRESSES: Final = ("material:vaddressmode", "material:uaddressmode")
CHART: Final = "material:texcoord"
_EDGE: Final = "material:edge-meters"
_UNIFORM: Final = "material:texel"
_COMPONENTS: Final = "material:components"
_LIMITS: Final = "material:limits"
_PROPERTIES: Final = "material:properties"
_IDENTITY: Final = "material:identity"

_HIGHLIGHTS: Final = MappingProxyType({
    "resolved_": ("specular_roughness", "anisotropy", ""),
    "coat_resolved_": ("coat_roughness", "coat_anisotropy", "coat_"),
    "haze_resolved_": ("haze_roughness", "haze_anisotropy", ""),
    "joined_": ("specular_roughness", "anisotropy", ""),
})

SLOPES: Final = MappingProxyType({f"geometry_{layer}normal": f"{layer}slope" for layer in ("", "coat_")})

_WIRED: Final = frozenset({"fluorescence", "fluorescence_band", "metamerism", "fuzz_lean", "haze_lean", "retroreflection", "displacement", "spread_slope"}).union({
    "edge_tint",
    "scattering",
    "dispersion",
    "thickness",
    "coat_thickness",
    COVERAGE,
    "height",
    "coat_height",
})
"""What a restatement reads that neither an input names nor a derived property follows from."""

# --- [TYPES] ----------------------------------------------------------------------------


class Window(msgspec.Struct, frozen=True):
    """Rectangle of texels counted from the top left of a raster."""

    left: int
    top: int
    width: int
    height: int

    @classmethod
    def cut(cls, shape: tuple[int, int], side: tuple[int, int], /) -> tuple[Self, ...]:
        """Cuts a raster of `shape` rows and columns into windows of at most `side`, from the top row by row."""
        rows, columns = shape
        return tuple(cls(left, top, min(side[1], columns - left), min(side[0], rows - top)) for top in range(0, rows, side[0]) for left in range(0, columns, side[1]))

    @classmethod
    def bands(cls, shape: tuple[int, int], /, *, texels: int = 2**22) -> tuple[Self, ...]:
        """Cuts a raster into full-width windows of about `texels` each, taking at least one row."""
        return cls.cut(shape, (max(1, texels // shape[1]), shape[1]))

    def shape(self, reduction: int = 1, /) -> tuple[int, int]:
        """Rows and columns of complete squares of the given side."""
        return self.height // reduction, self.width // reduction

    def repeats(self, shape: tuple[int, int], periodic: tuple[bool, bool], /) -> tuple[bool, bool]:
        """Axes along which the window spans a full period."""
        return periodic[0] and self.height == shape[0], periodic[1] and self.width == shape[1]

    def fitted(self, texels: int | None, /) -> tuple[int, int]:
        """Rows and columns at native size or with the longer side reduced to at most the given texels."""
        scale = 1.0 if texels is None else min(1.0, texels / max(self.width, self.height))
        return max(1, round(self.height * scale)), max(1, round(self.width * scale))

    def texels(self, step: int = 1, /) -> "tuple[slice[int, int, int], slice[int, int, int]]":
        """Rows and columns of a raster under this window, or the middle of each square of `step` texels."""
        return slice(self.top + step // 2, self.top + self.height, step), slice(self.left + step // 2, self.left + self.width, step)

    def grown(self, shape: tuple[int, int], margin: int, step: int = 1, /) -> "tuple[Self, tuple[slice[int, int, None], slice[int, int, None]]]":
        """Adds up to `margin` squares of `step` texels on each side within a raster of `shape`, and tells which of the squares were there before."""
        rooms = (self.left, self.top, shape[1] - self.left - self.width, shape[0] - self.top - self.height)
        left, top, right, below = (min(margin, room // step) for room in rooms)
        whole = type(self)(self.left - left * step, self.top - top * step, self.width + (left + right) * step, self.height + (top + below) * step)
        return whole, (slice(top, top + self.height // step), slice(left, left + self.width // step))


class OpenPBR(msgspec.Struct, frozen=True, eq=False):
    """A bake as the inputs OpenPBR 1.1 names, in SI units and linear Rec.709.

    - `terms`: `(rows, columns, lanes)` by input name, `(1, 1, lanes)` where one value holds everywhere. Lobes of zero weight are left out
    - `axes`: Stretch of the `specular`, `coat` and `haze` highlights as a vector at twice its angle, x right and y up, its length the anisotropy
    - `haze`: Share of the reflection in each band that a second highlight takes, and its roughness, which OpenPBR has no input for
    - `flash`: Color of the light that fibers or layers inside the body send back along themselves, the share of the body's light that leaves so, and the way out of them x right and y up,
        bent as light leaves the body, then the fraction that left through a coat. `base_color` holds its mean. Its highlight is that of the haze, and one value of no share stands for a body without it
    """

    terms: Mapping[str, Plane]
    axes: Mapping[str, Plane]
    haze: Plane
    flash: Plane
    fluorescence: Plane
    fluorescence_band: Plane
    metamerism: Plane
    fuzz_normal: Plane
    spread_normal: Plane
    displacement: Plane
    retroreflection: Plane

    @staticmethod
    def properties(listing: Listing, /) -> tuple[str, ...]:
        """Stored properties a restatement reads, so a bake for shading forms these alone."""
        fed = {channel.exchange for channel in listing.properties if channel.inputs}
        parents = {parent for name, (parent, _) in listing.subchannels.items() if name in fed}
        required = _WIRED | fed | parents | {source for name, sources in listing.sources.items() if name not in SLOPES for source in sources}
        return tuple(name for name in listing.stored if name in required or name.startswith(("sheet_", "reverse_")))


class MaterialMaps(msgspec.Struct, frozen=True, eq=False):
    """Top-first `(rows, columns, lanes)` values by the exchange name of a listed property, `(1, 1, lanes)` where one value holds everywhere.

    - `pitch`: Meters between texels
    - `uv_map`: UV layer the texels follow, `None` for a tile that repeats
    - `edge`: Longest mesh edge in meters the relief needs to show in the outline, `None` to leave relief to shading
    - `limits`: Least and most of each lane by property, `(2, lanes)`, over the surface these texels are a window of
    - `repeats`: Whether the rows, and the columns, go on at the opposite side as those of a tile do. Those of a UV layer never do
    """

    listing: Listing
    values: Mapping[str, Plane]
    shape: tuple[int, int] | None = None
    metadata: Mapping[str, str] = MappingProxyType({})
    pitch: float | None = None
    uv_map: str | None = None
    edge: float | None = None
    limits: Mapping[str, Plane] = MappingProxyType({})
    repeats: tuple[bool, bool] = (True, True)

    @classmethod
    def of(cls, listing: Listing, values: Iterable[tuple[str, Plane]], /, *, pitch: float | None = None, uv_map: str | None = None) -> Self:
        """Takes planes one after the other and keeps one texel of every property that is the same everywhere."""
        held = {name: (plane.shape[:2], plane if numpy.ptp(plane, axis=(0, 1)).any() else plane[:1, :1].copy()) for name, plane in values}
        rows, columns = numpy.broadcast_shapes((1, 1), *(extent for extent, _ in held.values()))
        return cls(listing, {name: plane for name, (_, plane) in held.items()}, (rows, columns), pitch=pitch, uv_map=uv_map)

    @classmethod
    def composed(cls, parts: Iterable[tuple[NDArray[numpy.bool_], Self]], /) -> Self:
        """Takes each texel from the part whose mask holds it, over parts of one listing and raster. The first part gives the texels no mask holds."""
        masks, held = zip(*parts, strict=True)
        first: Self = held[0]
        channels, conditions = first.listing.channels, [mask[..., None] for mask in reversed(masks)]
        names = (name for name in dict.fromkeys(chain.from_iterable(part.values for part in held)) if not channels[name].derived or all(name in part.values for part in held))
        laid = ((name, numpy.select(conditions, [part[name] for part in reversed(held)], first[name])) for name in names)
        return msgspec.structs.replace(first, values=cls.of(first.listing, laid).values)

    @property
    def extent(self) -> tuple[int, int]:
        """Rows and columns of the bake, including a completely uniform raster."""
        return self.shape or max((plane.shape[:2] for plane in self.values.values()), default=(1, 1))

    @property
    def varying(self) -> Mapping[str, Plane]:
        """Properties that differ between texels."""
        return {name: values for name, values in self.values.items() if values.shape[:2] != (1, 1)}

    @property
    def outermost(self) -> Plane:
        """Height in meters of the outermost surface, the substance's own where the bake states no coat height."""
        return self["height"] if (coat := self.sampled("coat_height")) is None else coat

    @property
    def laid(self) -> Plane:
        """Depth in meters of the coat that lies on the substance, its reference depth where neither height tells."""
        coat, thickness = self.sampled("coat_height"), self["coat_thickness"]
        if coat is None:
            return thickness
        body = self["height"]
        return numpy.where(coat > body, coat - body, thickness)

    @property
    def returned(self) -> Plane:
        """Color of the light the body sends back, by its weight and with the haze that comes from inside it."""
        body, haze = self["base_color"], self["haze"]
        inside = haze[..., 3:] * self["haze_within"]
        color = body[..., :3] if (body[..., 3:] == 1.0).all() else body[..., :3] * body[..., 3:]
        return color * (1.0 - inside + inside * haze[..., :3]) if inside.any() else color

    @property
    def flashes(self) -> bool:
        """Whether fibers or layers inside the body send light back along themselves anywhere on the surface."""
        return bool(self.reach("haze_within")[1, 0] * self.reach("haze")[1, 3] > 0.0)

    @property
    def surveyed(self) -> Self:
        """The same maps with their extent and the limits of every property over the texels they cover, for whoever cuts many windows."""
        missing = tuple(name for name in self.values if name not in self.limits)
        return msgspec.structs.replace(self, shape=self.extent, limits={**self.limits, **self.covered_limits(missing)}) if missing or self.shape is None else self

    # --- [CHANNELS]

    def sampled(self, name: str, /, *, source: Mapping[str, Plane] | None = None) -> Plane | None:
        """Reads a property or its packed lanes from the given planes, by default the bake itself."""
        planes = self.values if source is None else source
        match planes.get(name), self.listing.subchannels.get(name):
            case None, (parent, lanes) if parent in planes:
                return planes[parent][..., lanes]
            case plane, _:
                return plane

    def __getitem__(self, name: str, /) -> Plane:
        """Returns a property as stated. A stored one nobody stated has the value of an untouched surface, a slope that of its relief, and a derived one is formed at each read, as the shader library forms it."""
        plane, channel = self.sampled(name), self.listing.channels[name]
        if plane is not None:
            return plane
        if name in SLOPES.values():
            return _slope(name.removesuffix("slope"), self)
        return _DERIVED[name][1](self).astype(numpy.float32) if channel.derived else numpy.array([[channel.unformed]], numpy.float32)

    def reach(self, name: str, /) -> Plane:
        """Least and most of each lane of a property over the whole surface."""
        ends = self.sampled(name, source=self.limits)
        return extremes(self[name]) if ends is None else ends

    def covered_limits(self, names: Iterable[str], /) -> dict[str, Plane]:
        """Limits over painted texels, measuring coverage itself over the full raster."""
        mask = self[COVERAGE][..., 0] > 0.0 if COVERAGE in self.listing.channels else None
        covered = None if mask is None or mask.all() else mask
        return {name: extremes(self[name], covered=None if name == COVERAGE else covered) for name in names}

    # --- [TRANSFORMS]

    def window(self, window: Window, /) -> Self:
        """Cuts every varying property to one window, which keeps the limits of the whole and goes on at the opposite side only where it spans it."""
        whole, area = self.surveyed, window.texels()
        return msgspec.structs.replace(
            whole, values={**self.values, **{name: plane[area] for name, plane in self.varying.items()}}, shape=window.shape(), repeats=window.repeats(whole.extent, self.repeats)
        )

    def extended(self, texels: float = math.inf, /, *, periodic: tuple[bool, bool] = (False, False)) -> Self:
        """Extends covered texels by distance, with optional row and column wrapping, leaving coverage as baked."""
        covered = self[COVERAGE][..., 0] > 0.0
        if texels <= 0 or covered.all() or not covered.any():
            return self
        padding = tuple(math.ceil(min(size // 2, texels)) * wrap for size, wrap in zip(covered.shape, periodic, strict=True))
        gaps = numpy.pad(~covered, tuple((pad, pad) for pad in padding), mode="wrap") if any(padding) else ~covered
        nearest = distance_transform_edt(gaps, return_distances=False, return_indices=True)[:, *(slice(pad, pad + size) for pad, size in zip(padding, covered.shape, strict=True))]
        own = numpy.indices(covered.shape, dtype=nearest.dtype, sparse=True)
        apart = tuple(indices - pad - line for indices, pad, line in zip(nearest, padding, own, strict=True))
        within = numpy.square(apart[0], dtype=numpy.float32) + numpy.square(apart[1], dtype=numpy.float32) <= texels**2
        samples = tuple(numpy.where(within, (line + offset) % size, line) for line, offset, size in zip(own, apart, covered.shape, strict=True))
        return msgspec.structs.replace(self, values={**self.values, **{name: values[samples] for name, values in self.varying.items() if name != COVERAGE}})

    def openpbr(self, *, white_luminance: float = 1.0, lights: tuple[tuple[float, tuple[float, float, float] | None], ...] = ()) -> OpenPBR:
        """Restates the bake as OpenPBR 1.1, with emission of `white_luminance` cd/m² as 1.0.

        Metal and body share the base and specular inputs by metalness. The medium takes a scattering
        coefficient over a depth that keeps its extinction and every coefficient at most 1. Each highlight
        widens by the relief a texel hides, along the way that relief leans. A window
        scales by the limits of the whole surface, so windows of one bake meet.

        Returns:
            Terms and highlight axes, with what OpenPBR has no input for.
        """
        tiny = numpy.finfo(numpy.float32).tiny
        stored = tuple(channel for channel in self.listing.properties if not channel.derived)
        fed = {term: (channel.exchange, lanes) for channel in stored for term, lanes in zip(channel.inputs, (slice(3), slice(3, None)), strict=False)}
        given = {term: self[name][..., lanes] for term, (name, lanes) in fed.items()}
        conductor, scattering = self["conductor"], self["scattering"]
        metalness, share = numpy.maximum(conductor[..., 3:], given["base_metalness"]), _faced(self["haze"][..., :3], self)

        def joined(body: Plane, metal: Plane, /) -> Plane:
            return body if numpy.array_equal(body, metal) or not metalness.any() else body + metalness * (metal - body)

        up = numpy.array((1.0, -1.0), numpy.float32)

        def axis(moment: Plane, /) -> Plane:
            if not moment.any():
                return numpy.zeros((1, 1, 2), numpy.float32)
            strength = numpy.minimum(numpy.linalg.norm(moment, axis=-1, keepdims=True), 1.0 - 2.0**-12)
            narrowed = numpy.sqrt(1.0 - strength**2)
            stretch = 2.0 * strength / (1.0 + strength + narrowed)
            return numpy.asarray(moment / numpy.maximum(strength, tiny) * stretch * up, dtype=moment.dtype)

        (specular, along), (coat, across), (wide, crossed) = (_highlight(lobe, self) for lobe in ("resolved_", "coat_resolved_", "haze_resolved_"))
        optical, densest = (-numpy.log(numpy.clip(color[..., :3], tiny, 1.0)) for color in (self["transmission_color"], self.reach("transmission_color")[0]))
        clearing = 1.0 / max(1.0, float((self.reach("scattering")[1] * densest).max()), float(densest.max()) / -math.log(1e-5))
        span = numpy.where(given["transmission_depth"] > 0.0, numpy.float32(clearing), numpy.float32(1.0))
        farthest = self.reach("subsurface_radius_scale")[1].max(keepdims=True).reshape(1, 1, 1)
        reference, one = self["coat_thickness"], numpy.ones((1, 1, 1), numpy.float32)
        terms = given | {
            "base_color": joined(self.returned, conductor[..., :3]),
            "base_weight": one,
            "base_metalness": metalness,
            "specular_color": joined(given["specular_color"], self["edge_tint"]),
            "specular_weight": joined(given["specular_weight"], self["conductor_weight"]),
            "specular_roughness": specular,
            "transmission_color": numpy.exp(-span * optical),
            "transmission_depth": span * given["transmission_depth"],
            "transmission_scatter": span * scattering * optical,
            "transmission_dispersion_scale": self["dispersion"],
            "transmission_dispersion_abbe_number": one,
            "subsurface_radius": farthest,
            "subsurface_radius_scale": given["subsurface_radius_scale"] / numpy.maximum(farthest, tiny),
            "coat_color": given["coat_color"] ** numpy.where(reference > 0.0, self.laid / numpy.maximum(reference, tiny), 1.0),
            "coat_roughness": coat,
            "emission_luminance": given["emission_luminance"] / white_luminance,
        }
        idle = tuple(
            term.removesuffix(measure)
            for term, (name, lanes) in fed.items()
            for measure in ("weight", "luminance")
            if term.endswith(measure) and term not in {"base_weight", "specular_weight"} and not self.reach(name)[1, lanes].any()
        )
        flashes = self.flashes
        lean = self["fuzz_lean"] * up
        spread = beside(-self["spread_slope"] * up, one)
        return OpenPBR(
            terms={term: numpy.asarray(plane, numpy.float32) for term, plane in terms.items() if not term.startswith(idle)},
            axes={"specular": axis(along), "coat": axis(across), "haze": axis(crossed)},
            haze=beside(share, wide) if share.any() or flashes else numpy.zeros((1, 1, 4), numpy.float32),
            flash=_flash(self, wide, crossed, lights) if flashes else numpy.zeros((1, 1, 8), numpy.float32),
            fluorescence=self["fluorescence"],
            fluorescence_band=self["fluorescence_band"] * 1e-6,
            metamerism=self["metamerism"],
            fuzz_normal=beside(lean, numpy.sqrt(numpy.maximum(1.0 - (lean**2).sum(axis=-1, keepdims=True), 0.0))),
            spread_normal=unit_vectors(spread),
            displacement=self["displacement"] * up,
            retroreflection=self["retroreflection"],
        )

    def joined(self) -> Self:
        """The same surface with one highlight, which holds its haze and the relief a texel hides, for a reader that has no other place for them."""
        width, moment = _highlight("joined_", self)
        taken = {source for name, sources in self.listing.sources.items() if name.startswith("joined_") for source in sources} | {"haze_lean"}
        hidden = {name: numpy.array([[self.listing.channels[name].unformed]], numpy.float32) for name in taken}
        held = {**hidden, "base_color": beside(self.returned, numpy.ones((1, 1, 1), numpy.float32)), "specular_roughness": width, "anisotropy": moment}
        return msgspec.structs.replace(self, values={**self.values, **held}, limits={name: reach for name, reach in self.limits.items() if name not in held})

    # --- [FILES]

    def fields(self, without: Container[str] = (), /) -> dict[str, str]:
        """States where the texels lie and what is the same on all of them, whole properties and single lanes, as text any image file can take, `without` what else holds, as `base_color` or `base_color.3`."""
        channels = self.listing.channels
        ends = {**self.limits, **{name: extremes(plane) for name, plane in self.values.items() if plane.shape[:2] == (1, 1)}}
        even = {
            name: {at: least for index, (least, most) in enumerate(numpy.nan_to_num(ends[name]).T.tolist()) if least == most and (at := f"{name}.{index}") not in without}
            for name in self.listing.distinct(ends)
            if name not in without and not channels[name].derived
        }
        whole = {name: tuple(lanes.values()) for name, lanes in even.items() if len(lanes) == channels[name].lanes}
        apart = {at: value for name, lanes in even.items() if name not in whole for at, value in lanes.items()}
        addresses = {name: "periodic" if repeated and self.uv_map is None else "clamp" for name, repeated in zip(ADDRESSES, self.repeats, strict=True)}
        placed = {name: str(value) for name, value in ((PITCH, self.pitch), (CHART, self.uv_map), (_EDGE, self.edge)) if value is not None}
        return {**placed, **addresses, _UNIFORM: msgspec.json.encode(whole).decode(), _COMPONENTS: msgspec.json.encode(apart).decode()}

    def described(self, fields: Mapping[str, str], /) -> Outcome[Self]:
        """The same texels as the text `fields` of a file describe them: where they lie, and what they all share of the listed properties nothing here states."""
        channels = self.listing.channels

        def placed(uniform: Mapping[str, tuple[float, ...]], /) -> Self:
            shared = {name: numpy.array([[lanes]], numpy.float32) for name, lanes in uniform.items() if name in channels and len(lanes) == channels[name].lanes}
            pitch, edge = (float(fields[name]) if name in fields else None for name in (PITCH, _EDGE))
            rows, columns = (fields.get(name) != "clamp" for name in ADDRESSES)
            return msgspec.structs.replace(self, values=shared | dict(self.values), pitch=pitch, uv_map=fields.get(CHART), edge=edge, repeats=(rows, columns))

        return decoded_field(fields, _UNIFORM, dict[str, tuple[float, ...]], {}).map(placed)

    def write(self, path: Path, /, *, metadata: Mapping[str, str] = MappingProxyType({})) -> Outcome[Path]:
        """Writes one lossless OpenEXR layer for each property that varies or follows from others, and what every texel shares into the header."""
        if not self.values:
            return Error(Fault.of(Reason.ABSENT, path, member="material layers"))

        whole = self.surveyed

        def read(window: Window, /) -> Generator[float, None, Outcome[Self]]:
            yield 1.0
            return Ok(whole.window(window))

        return run_steps(self.stream(path, self.extent, read, metadata=metadata, repeats=self.repeats))

    @classmethod
    def stream(
        cls,
        path: Path,
        shape: tuple[int, int],
        read: Callable[[Window], Generator[float, None, Outcome[Self]]],
        /,
        *,
        texels: int = 2**22,
        identity: str = "",
        metadata: Mapping[str, str] = MappingProxyType({}),
        repeats: tuple[bool, bool] = (True, True),
    ) -> Generator[float, None, Outcome[Path]]:
        """Writes a surface of `shape` rows and columns that `read` forms in full-width windows from the top down, about `texels` of it in memory at once.

        The first window names the properties of the file, and every other one holds them. One whose limits
        say that it is the same on the whole surface goes into the header. Closing the generator before its
        end leaves the path as it was. `identity` states what the texels were
        formed from, for whoever would form them again, and `repeats` whether the rows and columns of
        the whole surface go on at the opposite side.

        Returns:
            Path, or the fault of the window that failed.

        Yields:
            Share done.
        """

        def opened(scope: ExitStack, first: Self, /) -> Outcome[tuple[BandFile, Mapping[str, Plane]]]:
            planes, channels = first.listing.distinct(first.values), first.listing.channels
            even = _level({name: reach for name, reach in first.limits.items() if name in planes and not channels[name].derived})
            layers = tuple(name for name in planes if name not in even) or planes[:1]
            limits = {name: _unreached(channels[name].lanes) for name in layers}
            described = {_LIMITS: _limits_text(limits), _PROPERTIES: msgspec.json.encode(first.listing.properties).decode()} | ({_IDENTITY: identity} if identity else {})
            stated = {**first.metadata, **metadata, **msgspec.structs.replace(first, values={**first.values, **even}, repeats=repeats).fields(layers), **described}
            return BandFile.open(scope, path, shape, tuple(f"{name}.{lane}" for name in layers for lane in _lanes(channels[name])), stated).map(lambda file: (file, limits))

        def appended(window: Window, maps: Self, held: tuple[BandFile, Mapping[str, Plane]], /) -> Outcome[tuple[BandFile, Mapping[str, Plane]] | None]:
            file, limits = held
            missing = tuple(name for name in limits if maps.sampled(name) is None)
            if missing or maps.extent != window.shape():
                return Error(Fault.of(Reason.OUTSIDE, path, missing or maps.extent, member=f"windows of {window.width} by {window.height} texels holding every property"))
            found = maps.covered_limits(limits)
            return file.write(window.top, beside(*(maps[name] for name in limits), shape=maps.extent)).map(lambda _: (file, {name: widest((ends, found[name])) for name, ends in limits.items()}))

        def written(scope: ExitStack, held: tuple[BandFile, Mapping[str, Plane]] | None, window: Window, /) -> Generator[float, None, Outcome[tuple[BandFile, Mapping[str, Plane]] | None]]:
            band = yield from read(window)
            return band.bind(lambda maps: (opened(scope, maps) if held is None else Ok(held)).bind(partial(appended, window, maps)))

        def published(held: tuple[BandFile, Mapping[str, Plane]] | None, /) -> Outcome[Path]:
            if held is None:
                return Error(Fault.of(Reason.ABSENT, path, member="texels"))
            file, limits = held
            return file.publish(_limits_text({name: _unreached(ends.shape[1]) for name, ends in limits.items()}), _limits_text(limits))

        with ExitStack() as scope:
            return (yield from in_bands(shape, Ok(None), partial(written, scope), texels=texels)).bind(published)


class MaterialFile(msgspec.Struct, frozen=True, eq=False):
    """Maps in an OpenEXR file, its header read once and its texels whole or in windows.

    - `summary`: What the header states of the maps, every uniform property with its value and the limits of all of them
    - `layers`: Where the texels of the other properties lie
    """

    file: Multilayer
    summary: MaterialMaps
    layers: Mapping[str, Layer]

    @classmethod
    def read(cls, path: Path, listing: Listing | None = None, /) -> Outcome[Self]:
        """Reads what a file holds without its texels, by the properties it lists itself where no `listing` is given."""

        def schema(texts: Mapping[str, str], /) -> Outcome[Listing]:
            if listing is not None:
                return Ok(listing)
            packaged = packaged_listing()
            stated = packaged.default_value(Listing())
            return decoded_field(texts, _PROPERTIES, tuple[Channel, ...], ()).bind(lambda held: Ok(msgspec.structs.replace(stated, properties=held)) if held else packaged)

        def indexed(file: Multilayer, texts: Mapping[str, str], held: Listing, /) -> Outcome[Self]:
            layers = tuple((layer.title, layer) for layer in file.layers if layer.title in held.channels)
            repeated = tuple(name for name, count in Counter(name for name, _ in layers).items() if count > 1)
            if not layers or repeated:
                return Error(Fault.of(Reason.UNMET, path, repeated, member="one layer for each property") if repeated else Fault.of(Reason.ABSENT, path, member="material layers"))

            def summarized(limits: Mapping[str, tuple[tuple[float, ...], tuple[float, ...]]], /) -> Outcome[MaterialMaps]:
                strangers = tuple(name for name, ends in limits.items() if name not in held.channels or {len(lanes) for lanes in ends} != {held.channels[name].lanes})
                if strangers:
                    return Error(Fault.of(Reason.OUTSIDE, path, strangers, member="properties of the listing with all their lanes"))
                reaches, spec = {name: numpy.array(ends, numpy.float32) for name, ends in limits.items()}, file.parts[layers[0][1].part]
                metadata = {name: text for name, text in texts.items() if name not in {PITCH, CHART, _EDGE, _UNIFORM, _COMPONENTS, _LIMITS, _PROPERTIES, *ADDRESSES}}
                return MaterialMaps(held, _level(reaches), (spec.full_height, spec.full_width), metadata, limits=reaches).described(texts)

            summary = decoded_field(texts, _LIMITS, dict[str, tuple[tuple[float, ...], tuple[float, ...]]], {}).bind(summarized)
            return summary.map(lambda found: cls(file, found, {name: layer for name, layer in layers if name not in found.values}))

        def opened(file: Multilayer, /) -> Outcome[Self]:
            texts = {name: value for name, value in file.metadata().items() if name.startswith("material:") and isinstance(value, str)}
            return schema(texts).bind(partial(indexed, file, texts))

        return Multilayer.read(path).bind(opened)

    @property
    def source(self) -> str:
        """Identity of what its texels were formed from, blank where the file states none."""
        return self.summary.metadata.get(_IDENTITY, "")

    @property
    def identity(self) -> str:
        """Tells its texels from those of another file, by their source or else by when the file was written."""
        written = self.file.path.stat()
        return self.source or f"{written.st_mtime_ns} {written.st_size}"

    def maps(self, channels: Iterable[str] | None = None, /, *, window: Window | None = None) -> Outcome[MaterialMaps]:
        """Reads the texels of every property or of some, over the whole surface or one window that keeps the limits of the whole."""
        listing = self.summary.listing
        wanted = self.layers.keys() if channels is None else {held for name in channels for held in (name, *listing.subchannels.get(name, ())[:1])}
        layers = {name: layer for name, layer in self.layers.items() if name in wanted}
        left, top, width, height = self.file.display
        area = (left, top, width, height) if window is None else (left + window.left, top + window.top, window.width, window.height)
        planes = self.file.planes((layer.picked(_lanes(listing.channels[name])) for name, layer in layers.items()), window=area)

        def held(read: tuple[Plane, ...], /) -> MaterialMaps:
            texels = dict(zip(layers, read, strict=True))
            if window is None and any(name not in self.summary.limits for name in texels):
                texels = dict(MaterialMaps.of(listing, texels.items()).values)
            stated = self.summary if window is None else self.summary.window(window)
            return msgspec.structs.replace(stated, values={**stated.values, **texels})

        return planes.map(held)

    def surveyed(self, *, texels: int = 2**22) -> Outcome[Self]:
        """Finds the limits a file of another program leaves out, reading it once in windows of about `texels`."""
        absent = tuple(name for name in self.layers if name not in self.summary.limits)
        if not absent:
            return Ok(self)

        def joined(parts: tuple[dict[str, Plane], ...], /) -> Self:
            limits = {name: widest(part[name] for part in parts) for name in absent}
            level = _level(limits)
            summary = msgspec.structs.replace(self.summary, values={**self.summary.values, **level}, limits={**self.summary.limits, **limits})
            return msgspec.structs.replace(self, summary=summary, layers={name: layer for name, layer in self.layers.items() if name not in level})

        windows = Window.bands(self.summary.extent, texels=texels)
        return completed(self.maps((*absent, COVERAGE), window=window).map(lambda maps: maps.covered_limits(absent)) for window in windows).map(joined)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [FIELDS]


def constants(fields: Mapping[str, str], /) -> Outcome[dict[str, float]]:
    """Reads by address each component the text of a file states for all its texels, one stated apart before that of a whole property."""
    stated = combined(decoded_field(fields, _UNIFORM, dict[str, tuple[float, ...]], {}), decoded_field(fields, _COMPONENTS, dict[str, float], {}))
    return stated.map(lambda whole, apart: {f"{name}.{index}": value for name, lanes in whole.items() for index, value in enumerate(lanes)} | apart)


def decoded_field[T](fields: Mapping[str, str], name: str, form: TypeForm[T], absent: T, /) -> Outcome[T]:
    """Reads what a text field of a file states as JSON."""
    decode = catch(msgspec.json.Decoder(form).decode, exception=msgspec.DecodeError)
    return decode(fields[name]).map_error(partial(Fault.of, Reason.INVALID, name)) if name in fields else Ok(absent)


def _lanes(channel: Channel, /) -> tuple[str, ...]:
    return tuple(("RGBA" if channel.color else "XYZW")[: channel.lanes])


def _limits_text(limits: Mapping[str, Plane], /) -> str:
    """States the least and most of each lane as JSON whose length follows from the names alone, so a header can take it once the texels are written."""

    def row(lanes: Plane, /) -> str:
        return ",".join(f"{value: .8e}" for value in numpy.nan_to_num(numpy.asarray(lanes, numpy.float32)).tolist())

    return f"{{{','.join(f'"{name}":[[{row(least)}],[{row(most)}]]' for name, (least, most) in limits.items())}}}"


# --- [DERIVED]


def _color(maps: MaterialMaps, /) -> Plane:
    metal, body = maps["conductor"], maps.returned
    return beside(body + metal[..., 3:] * (metal[..., :3] * maps["conductor_weight"] - body), maps["geometry_opacity"])


def _faced(bands: Plane, maps: MaterialMaps, /) -> Plane:
    """Share of the light off a face that its haze takes in some bands, without the haze from inside the body."""
    share = bands * maps["haze"][..., 3:]
    inside = share * maps["haze_within"]
    return (share - inside) / numpy.maximum(1.0 - inside, numpy.finfo(numpy.float32).tiny) if inside.any() else share


def _flash(maps: MaterialMaps, width: Plane, moment: Plane, lights: tuple[tuple[float, tuple[float, float, float] | None], ...], /) -> Plane:
    """States the light that fibers or layers inside the body send out through its face.

    The face turns back what meets it aslant, so a wide flash sends out less of itself than a narrow one. A rough face scatters
    a part of the rest, less of it under a coat of like index. Whatever stays leaves with the matte light. Fibers seem to lean by
    the index of the body as much as they do.

    Returns:
        Its color, its share of what the body returns, the way it faces and how much of it comes through a coat.
    """
    body, haze, index, coated = maps["base_color"], maps["haze"], maps["specular_ior"], maps["coat_color"][..., 3:]
    spread = 2.0 * index**3 * width**4
    leaving = 1.0 / numpy.sqrt((1.0 + spread) ** 2 - (numpy.linalg.norm(moment, axis=-1, keepdims=True) * spread) ** 2)
    bare, covered = (numpy.exp(-7.5 * maps["specular_roughness"] ** 2 * numpy.abs(index / outside - 1.0)) for outside in (1.0, maps["coat_ior"]))
    through = coated * covered
    total = (1.0 - coated) * bare + through
    lean = maps["haze_lean"] * numpy.array((1.0, -1.0), numpy.float32)
    square = (lean**2).sum(axis=-1, keepdims=True)
    axis = numpy.sqrt(numpy.maximum(1.0 - square, 0.0))

    def reached(direction: tuple[float, float, float] | None, /) -> Plane:
        """Share escaping total internal reflection after a ray bends in and turns on the leaning fibers."""
        if direction is None:
            return numpy.asarray(numpy.exp(-8.0 * square / (1.0 + 2.8 * width**2)), numpy.float32)
        ray = numpy.asarray(direction, numpy.float32)
        normal = maps["geometry_normal"]
        cosine = numpy.clip((normal @ ray)[..., None], 0.0, 1.0)
        inside = numpy.sqrt(numpy.maximum(1.0 - (1.0 - cosine**2) / index**2, 0.0))
        across = (ray - normal * cosine)[..., :2] / index
        rising = numpy.maximum(2.0 * axis * ((across * lean).sum(axis=-1, keepdims=True) + inside * axis) - inside, 0.0)
        beyond = numpy.maximum(index * numpy.sqrt(numpy.maximum(1.0 - rising**2, 0.0)) - 1.0, 0.0)
        escaped = 1.0 - beyond / numpy.maximum(numpy.hypot(2.0 * index * width**2, beyond), numpy.finfo(numpy.float32).tiny)
        depth = numpy.maximum(inside, numpy.finfo(numpy.float32).tiny)
        return numpy.asarray(escaped * numpy.minimum(rising / depth, 1.0) * cosine / depth, numpy.float32)

    level = sum(power for power, _ in lights)
    lit = sum((power / level) * reached(direction) for power, direction in lights) if level > 0.0 else reached(None)
    share = haze[..., 3:] * maps["haze_within"] * leaving * total * lit
    leaned = maps["geometry_normal"] + beside(lean * index, numpy.zeros((1, 1, 1), numpy.float32))
    return beside(body[..., :3] * body[..., 3:] * haze[..., :3], share, unit_vectors(leaned), through / numpy.where(total > 0.0, total, 1.0))


def _slope(layer: str, maps: MaterialMaps, /) -> Plane:
    """Slope of a layer by its normals, else by its height. A coat of unstated relief lies on that of the body."""
    normal, height, pitch = maps.values.get(f"geometry_{layer}normal"), maps.sampled(f"{layer}height"), maps.pitch or 0.0
    if normal is not None:
        return numpy.asarray(normal[..., :2] * (-1.0, 1.0) / numpy.maximum(normal[..., 2:], numpy.finfo(numpy.float32).tiny), numpy.float32)
    if height is None and layer:
        return maps["slope"]
    if height is None or height.shape[:2] == (1, 1) or pitch <= 0.0:
        return numpy.zeros((1, 1, 2), numpy.float32)
    covered = numpy.broadcast_to(maps[COVERAGE][..., 0] > 0.0, height.shape[:2])
    return slope(height[..., 0], (pitch, pitch), covered=covered, periodic=maps.repeats if maps.uv_map is None else (False, False))


def _normal(slope: str, maps: MaterialMaps, /) -> Plane:
    facing = beside(maps[slope] * numpy.array((-1.0, 1.0), numpy.float32), numpy.ones((1, 1, 1), numpy.float32))
    return unit_vectors(facing)


def _highlight(lobe: str, maps: MaterialMaps, /) -> tuple[Plane, Plane]:
    """Widens a highlight by unresolved relief, combining the core and haze by reflected power for a single-lobe reader."""
    width, moment, layer = _HIGHLIGHTS[lobe]
    power, weighted = maps[width] ** 4, maps[moment]
    if lobe == "joined_":
        share = _faced(maps["haze"][..., :3].mean(axis=-1, keepdims=True), maps)
        own, haze = (1.0 - share) * power, share * maps["haze_roughness"] ** 4
        power = own + haze
        weighted = (own * weighted + haze * maps["haze_anisotropy"]) / numpy.where(power > 0.0, power, 1.0)
    whole, leaning = power + maps[f"{layer}slope_variance"], power * weighted + maps[f"{layer}slope_covariance"]
    most = numpy.maximum(whole, numpy.linalg.norm(leaning, axis=-1, keepdims=True))
    return numpy.minimum(whole, 1.0) ** 0.25, leaning / numpy.where(most > 0.0, most, 1.0)


def _direction(lobe: str, maps: MaterialMaps, /) -> Plane:
    """Strength of a stretched highlight and its angle in radians with y up."""
    _, moment = _highlight(lobe, maps)
    strength = numpy.minimum(numpy.linalg.norm(moment, axis=-1), 1.0)
    turn = numpy.where(strength > 0.0, -0.5 * numpy.arctan2(moment[..., 1], moment[..., 0]), 0.0)
    return numpy.stack((1.0 - numpy.sqrt((1.0 - strength) / (1.0 + strength)), turn), axis=-1)


# --- [PLANES]


def in_bands[S](shape: tuple[int, int], start: Outcome[S], step: Callable[[S, Window], Generator[float, None, Outcome[S]]], /, *, texels: int = 2**22) -> Generator[float, None, Outcome[S]]:
    """Carries a value over the full-width windows of a raster from the top down, about `texels` each.

    Returns:
        What the last step made of it, or the first fault, after which no window is taken.

    Yields:
        Share of the rows done.
    """
    rows, held = shape[0], start
    for window in Window.bands(shape, texels=texels):
        if isinstance(held, Error):
            return held
        held = yield from portion(step(held.ok, window), start=window.top / rows, share=window.height / rows)
    return held


def averaged(plane: Plane | NDArray[numpy.bool], times: int, /) -> Plane:
    """Averages each complete square of texels into one sample, leaving out partial squares."""
    rows, columns, lanes = plane.shape[0] // times, plane.shape[1] // times, plane.shape[2]
    return numpy.asarray(plane, numpy.float32) if times == 1 else plane[: rows * times, : columns * times].reshape(rows, times, columns, times, lanes).mean(axis=(1, 3), dtype=numpy.float32)


def beside(*planes: Plane, shape: tuple[int, int] = (1, 1)) -> Plane:
    """Puts the lanes of planes beside each other, over `shape` or the raster any of them has."""
    whole = numpy.broadcast_shapes(shape, *(plane.shape[:2] for plane in planes))
    return numpy.concatenate([numpy.broadcast_to(plane, (*whole, plane.shape[-1])) for plane in planes], axis=-1, dtype=numpy.float32)


def extremes(plane: Plane, /, *, covered: NDArray[numpy.bool] | None = None) -> Plane:
    """Least and most of each lane, infinite the other way round where there is no texel."""
    mask = True if covered is None else covered.any() if plane.shape[:2] == (1, 1) else covered[..., None]
    return numpy.stack((plane.min(axis=(0, 1), where=mask, initial=numpy.inf), plane.max(axis=(0, 1), where=mask, initial=-numpy.inf)))


def widest(parts: Iterable[Plane], /) -> Plane:
    """Least and most of each lane over those of several parts."""
    least, most = numpy.stack(tuple(parts), axis=1)
    return numpy.stack((least.min(axis=0), most.max(axis=0)))


def _unreached(lanes: int, /) -> Plane:
    return extremes(numpy.empty((0, 1, lanes), numpy.float32))


def _level(limits: Mapping[str, Plane], /) -> dict[str, Plane]:
    """One texel of each property whose lanes never leave one value."""
    return {name: reach[None, :1] for name, reach in limits.items() if (reach[0] == reach[1]).all()}


# --- [COMPOSITION] ----------------------------------------------------------------------

_DERIVED: Final[Mapping[str, tuple[str, Callable[[MaterialMaps], Plane]]]] = MappingProxyType({
    "color": ("base_color", _color),
    **{name: (slope, partial(_normal, slope)) for name, slope in SLOPES.items()},
    **{f"{lobe}roughness": (width, lambda maps, lobe=lobe: _highlight(lobe, maps)[0]) for lobe, (width, _, _) in _HIGHLIGHTS.items()},
    **{f"{lobe.removesuffix('resolved_')}direction": (moment, partial(_direction, lobe)) for lobe, (_, moment, _) in _HIGHLIGHTS.items()},
})

STORED: Final = MappingProxyType({name: stored for name, (stored, _) in _DERIVED.items()})

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["COVERAGE", "MaterialFile", "MaterialMaps", "OpenPBR", "Window", "averaged", "beside", "extremes", "in_bands", "widest"]
