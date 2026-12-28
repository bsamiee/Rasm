"""Texture sets of baked materials, packed as other programs read them."""

from collections.abc import Mapping
from functools import cache, cached_property
import math
from pathlib import Path
from types import MappingProxyType
from typing import Final, Self

from expression import Ok
from MaterialX.PyMaterialXCore import Document
from MaterialX.PyMaterialXFormat import writeToXmlString
import msgspec
import numpy
import OpenImageIO
import PyOpenColorIO

from rasm.rasters.color.processors import space_processor
from rasm.rasters.files.buffers import Depth
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import accumulated, Fault, Outcome
from rasm.records.files import atomic_write
from rasm.textures.errors import TextureReason
from rasm.textures.materials.derived import with_derived
from rasm.textures.materials.listing import Plane, Transform
from rasm.textures.materials.maps import MaterialMaps
from rasm.textures.materialx.surfaces import Chart, surface_document, SurfaceLane, Texture, Tile

# --- [VALUES] ---------------------------------------------------------------------------

_PROJECTED: Final[Mapping[str, tuple[str, int]]] = MappingProxyType({
    "base_color": ("color", 0),
    "base_metalness": ("conductor", 3),
    "coat_roughness": ("coat_resolved_roughness", 0),
    "geometry_opacity": ("color", 3),
    "specular_roughness": ("resolved_roughness", 0),
})
"""Derived property and lane that hold a term as another program shades it."""

# --- [TYPES] ----------------------------------------------------------------------------


class Lane(msgspec.Struct, frozen=True):
    """One lane of a property by its exchange name, `inverted` where a file holds it from its other end."""

    name: str
    index: int
    inverted: bool

    @classmethod
    def of(cls, address: str, /) -> Self:
        """Reads an address such as `-geometry_normal.1`."""
        name, _, index = address.removeprefix("-").partition(".")
        return cls(name, int(index or 0), address.startswith("-"))


class PackedFile(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True, dict=True):
    """One texture with its ordered channel addresses, encoding and stored precision."""

    suffix: str
    channels: tuple[str, ...]
    color: bool = False
    depth: str = Depth.UINT8.name

    @cached_property
    def lanes(self) -> tuple[Lane, ...]:
        """Lane of each channel."""
        return tuple(map(Lane.of, self.channels))

    def filename(self, stem: str, /) -> str:
        """Names the texture relative to its MaterialX document."""
        return f"{stem}_{self.suffix}.png"

    def limits(self, maps: MaterialMaps, position: int, /) -> tuple[float, float]:
        """Values encoded at black and white, measured per lane for unbounded properties."""
        lane = self.lanes[position]
        channel = maps.listing.channels[lane.name]
        ends = tuple(end for end in (channel.least, channel.most) if end is not None and abs(end) < numpy.finfo(numpy.float32).max)
        match ends:
            case _ if self.color and position < 3:
                return 0.0, 1.0
            case (_, _) if (channel.color and lane.index == 3) or (channel.transform is Transform.AXIS and lane.index == 0):
                return 0.0, 1.0
            case (least, most):
                return least, most
            case _:
                values = maps[lane.name][..., lane.index]
                return float(values.min()), float(values.max())

    def packed(self, maps: MaterialMaps, /, *, luminance: float | None = None) -> tuple[Plane, dict[str, str]]:
        """Linear pixels and decoding ranges before the file's color transform and quantization."""
        ranges = tuple(self.limits(maps, position) for position in range(len(self.lanes)))
        shared = {name for name in {lane.name for lane in self.lanes} if len({bounds for lane, bounds in zip(self.lanes, ranges, strict=True) if lane.name == name}) == 1}
        spans = {
            f"material:{lane.name}" if lane.name in shared else f"material:{lane.name}.{lane.index}": msgspec.json.encode(bounds).decode() for lane, bounds in zip(self.lanes, ranges, strict=True)
        }

        def encoded(lane: Lane, bounds: tuple[float, float], /) -> Plane:
            plane = maps[lane.name]
            values = plane[..., lane.index]
            if luminance is not None and lane.name == "emission_color" and lane.index < 3:
                values = values * (plane[..., 3] / (luminance or 1.0))
            least, most = bounds
            normalized = numpy.clip((values - least) / ((most - least) or 1.0), 0.0, 1.0)
            return numpy.broadcast_to(1.0 - normalized if lane.inverted else normalized, maps.extent)

        return numpy.stack(tuple(map(encoded, self.lanes, ranges)), axis=-1, dtype=numpy.float32), spans


class Delivery(msgspec.Struct, frozen=True):
    """Files written for another program, and what they could not carry."""

    paths: tuple[Path, ...]
    losses: tuple[Fault, ...] = ()


class TextureProfile(msgspec.Struct, frozen=True, dict=True):
    """A reusable channel layout for baking, packing and shading a set of textures."""

    files: tuple[PackedFile, ...]

    @cached_property
    def properties(self) -> tuple[str, ...]:
        """Baked properties needed by this layout, in first-use order."""
        return tuple(dict.fromkeys(lane.name for file in self.files for lane in file.lanes))

    def written(self, maps: MaterialMaps, folder: Path, stem: str, /) -> Outcome[Delivery]:
        """Writes the profile's PNGs with decoding metadata, then the MaterialX document that shades with them on the bake's tile or chart.

        Properties that follow from others are formed from them. One nobody stated is written at the value
        of an untouched surface.

        Returns:
            Files, and as losses what they leave out, unstated properties among them.
        """
        maps = with_derived(maps, self.properties)
        unstated = tuple(fault for name in self.properties if maps.sampled(name) is None for fault in Fault.of(TextureReason.OMITTED, stem, member=name))
        config = PyOpenColorIO.Config.CreateFromBuiltinConfig("cg-config-latest")
        luminance = self._luminance(maps)
        metadata = maps.attributes()
        if luminance is not None:
            metadata[f"material:{maps.listing.channels['emission_color'].inputs[1]}"] = str(luminance)

        def written(file: PackedFile, /) -> Outcome[Path]:
            pixels, spans = file.packed(maps, luminance=luminance)
            rows, columns, lanes = pixels.shape
            header = OpenImageIO.ImageSpec(columns, rows, lanes, OpenImageIO.FLOAT)
            image = ImageFile(pixels=pixels, colorspace="lin_rec709" if file.color else PyOpenColorIO.ROLE_DATA, header=header)
            shown = space_processor(config, "lin_rec709", "srgb_tx").map(lambda cpu: image.transformed(cpu, "srgb_tx", straight=True)) if file.color else Ok(image)
            path = folder / file.filename(stem)
            return shown.bind(lambda held: held.written(path, Storage(depth=Depth[file.depth]), metadata | spans, config, straight=True))

        document, losses = self.surface(maps, stem)
        return (
            accumulated(map(written, self.files))
            .bind(lambda paths: atomic_write(folder / f"{stem}.mtlx", writeToXmlString(document).encode()).map(lambda path: (*paths, path)))
            .map(lambda paths: Delivery(paths, (*unstated, *losses)))
        )

    def _luminance(self, maps: MaterialMaps, /) -> float | None:
        """Peak luminance carried by a color texture when the layout omits its fourth lane."""
        color = any(lane.name == "emission_color" and lane.index < 3 for file in self.files if file.color for lane in file.lanes[:3])
        separate = any(lane.name == "emission_color" and lane.index == 3 for file in self.files for lane in file.lanes)
        return float(maps["emission_color"][..., 3].max()) if color and not separate else None

    def surface(self, maps: MaterialMaps, stem: str, /) -> tuple[Document, tuple[Fault, ...]]:
        """Shades the packed files with OpenPBR, and lists what neither a file nor one value of an input carries."""
        surface, luminance = maps.openpbr(), self._luminance(maps)
        farthest = float(surface.terms["subsurface_radius"].max()) if "subsurface_radius" in surface.terms else 1.0
        losses: list[Fault] = []

        def metric(name: str, /) -> float:
            """Meters in one unit of a property the listing states in micrometers."""
            return 1e-6 if maps.listing.channels[name].code == "um" else 1.0

        def placed(file: PackedFile, position: int, /) -> SurfaceLane:
            low, high = file.limits(maps, position)
            lane = file.lanes[position]
            scale = 1.0 / farthest if lane.name == "subsurface_radius_scale" and lane.index < 3 else metric(lane.name)
            ends = (high, low) if lane.inverted else (low, high)
            return SurfaceLane(Texture(file.filename(stem), len(file.lanes), file.color), position, ends[0] * scale, ends[1] * scale)

        packed = {(lane.name, lane.index): placed(file, position) for file in self.files for position, lane in enumerate(file.lanes)}
        fed = {term: (channel.exchange, 3 * index) for channel in maps.listing.properties for index, term in enumerate(channel.inputs)}

        def carried(term: str, plane: Plane, /) -> tuple[float | SurfaceLane, ...]:
            """Finds the lanes of a file that hold a term, or states the one value left of it."""
            sources = tuple(held[term] for held in (_PROJECTED, fed) if term in held)
            count = plane.shape[-1]
            found = next((lanes for name, offset in sources if None not in (lanes := tuple(packed.get((name, offset + index)) for index in range(count)))), None)
            if term == "emission_luminance" and luminance is not None:
                return (luminance,)
            varies = numpy.ptp(plane, axis=(0, 1)).max() > numpy.finfo(numpy.float32).eps
            if found is not None and varies:
                return found
            if varies:
                losses.extend(Fault.of(TextureReason.APPROXIMATED, stem, "Its files hold one value for the whole surface", member=term))
            return tuple((plane.mean(axis=(0, 1), dtype=numpy.float64) * (metric(fed[term][0]) if term in fed else 1.0)).tolist())

        def stretched(prefix: str, axis: Plane, /) -> dict[str, tuple[float, ...]]:
            """States the direction of a brushed or turned highlight as one tangent."""
            x, y = axis.mean(axis=(0, 1), dtype=numpy.float64).tolist()
            strength, angle = math.hypot(x, y), 0.5 * math.atan2(y, x)
            if axis.shape[:2] != (1, 1):
                losses.extend(Fault.of(TextureReason.APPROXIMATED, stem, "Its files hold one direction for the whole surface", member=f"{prefix}_roughness_anisotropy"))
            tangent = "geometry_tangent" if prefix == "specular" else f"geometry_{prefix}_tangent"
            return {f"{prefix}_roughness_anisotropy": (strength,), tangent: (math.cos(angle), math.sin(angle), 0.0)} if strength > 0.0 else {}

        normals = {term: tuple(packed[term, index] for index in range(3)) for term in ("geometry_normal", "geometry_coat_normal") if (term, 0) in packed}
        coated = "coat_weight" in surface.terms
        terms = {
            **{term: carried(term, plane) for term, plane in surface.terms.items()},
            **stretched("specular", surface.axes["specular"]),
            **(stretched("coat", surface.axes["coat"]) if coated else {}),
            **{term: lanes for term, lanes in normals.items() if coated or term == "geometry_normal"},
        }
        height = next((packed[name, 0] for name in ("coat_height", "height") if (name, 0) in packed), None)
        relief = height is None and maps["height"].shape[:2] != (1, 1)
        for name in (*surface.omitted, *(("height",) if relief else ())):
            losses.extend(Fault.of(TextureReason.OMITTED, stem, member=name))
        rows, columns = maps.extent
        span = (maps.pitch * columns, maps.pitch * rows) if maps.pitch is not None else None
        return surface_document(f"material_{stem}", terms, Tile(span) if maps.uv_map is None else Chart(maps.uv_map), height=height), tuple(losses)


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def profiles() -> Mapping[str, TextureProfile]:
    """Reads the named texture layouts distributed with the library."""
    layouts = msgspec.json.decode(Path(__file__).with_name("profiles.json").read_bytes(), type=dict[str, tuple[PackedFile, ...]])
    return {name: TextureProfile(files) for name, files in layouts.items()}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Delivery", "Lane", "PackedFile", "TextureProfile", "profiles"]
