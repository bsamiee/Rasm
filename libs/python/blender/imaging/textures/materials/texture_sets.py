"""Texture sets on disk: which map a file name states, one physical window of all of them, and their relief in meters."""

from collections.abc import Iterable, Mapping
from enum import IntEnum
from functools import cache, cached_property
from itertools import starmap
from pathlib import Path
import re
from types import MappingProxyType
from typing import Literal, Self

from expression import Error, Ok, Some
import msgspec
import numpy
import OpenImageIO
import PyOpenColorIO

from rasm.rasters.analysis.texture import relief
from rasm.rasters.color.processors import space_processor
from rasm.rasters.files.images import opened, read_file
from rasm.records.faults import accumulated, completed, Fault, Outcome, Reason
from rasm.records.names import words
from rasm.textures.materials.listing import Listing, packaged_listing, Plane
from rasm.textures.materials.maps import COVERAGE, MaterialMaps, Window

# --- [TYPES] ----------------------------------------------------------------------------


class MapKind(IntEnum):
    """A texture's filename conventions, OpenPBR input, normal orientation and packed channels."""

    BASE_COLOR = 1, ("base_color", "base_map", "albedo", "diffuse", "diff", "colour", "color", "col"), "base_color"
    METALLIC = 2, ("metallic", "metalness", "metal"), "base_metalness"
    SPECULAR = 3, ("specular", "spec"), "specular_weight"
    GLOSS = 4, ("glossiness", "gloss", "smoothness")
    ROUGHNESS = 5, ("roughness", "rough"), "specular_roughness"
    NORMAL_DX = 6, ("normal_dx", "nor_dx", "nrm_dx"), "", "DIRECTX"
    NORMAL = 7, ("normal_gl", "normal", "nor", "nrm", "norm"), "", "OPENGL"
    BUMP = 8, ("bump",)
    DISPLACEMENT = 9, ("displacement", "disp", "height", "height_map")
    TRANSMISSION = 10, ("transmission", "transmissive"), "transmission_weight"
    EMISSION = 11, ("emission", "emissive", "emit"), "emission_color"
    ALPHA = 12, ("alpha", "opacity"), "geometry_opacity"
    OCCLUSION_ROUGHNESS_METALLIC = 13, ("occlusion_roughness_metallic", "orm", "arm")
    ROUGHNESS_METALLIC_OCCLUSION = 14, ("roughness_metallic_occlusion", "rma")
    METALLIC_ROUGHNESS_OCCLUSION = 15, ("metallic_roughness_occlusion", "mra")
    MASK = 16, ("mask_map",)
    OCCLUSION = 17, ("ambient_occlusion", "occlusion", "ao")

    aliases: tuple[str, ...]
    input: str
    convention: Literal["OPENGL", "DIRECTX"] | None

    def __new__(cls, value: int, aliases: tuple[str, ...], term: str = "", convention: Literal["OPENGL", "DIRECTX"] | None = None) -> Self:
        """Associates a persistent map role with file and shading conventions."""
        member = int.__new__(cls, value)
        member._value_, member.aliases, member.input, member.convention = value, aliases, term, convention
        return member

    @classmethod
    def of(cls, path: Path, /, *, names: Mapping["MapKind", tuple[str, ...]] = MappingProxyType({})) -> "MapKind | None":
        """Finds the map a file name tells, `names` adding words to it. A single letter counts as the last word alone, before the number of a tile.

        Returns:
            The map whose name stands nearest the end, the longest one there, or `None` for a tie or no name.
        """
        stem = "_".join(words(path.stem))
        places = {kind: max(((found.end(), len(found.group())) for word in (*kind.aliases, *names.get(kind, ())) for found in _map_pattern(word).finditer(stem)), default=(0, 0)) for kind in cls}
        nearest = max(places.values())
        match tuple(kind for kind, place in places.items() if place == nearest and any(place)):
            case (kind,):
                return kind
            case _:
                return None

    @classmethod
    def of_files(cls, paths: Iterable[Path], /, *, names: Mapping["MapKind", tuple[str, ...]] = MappingProxyType({})) -> "dict[Path, MapKind | None]":
        """Finds the map each file of one surface holds.

        A single file whose name tells none is the color where no other file is and every other name goes on
        from its own, as `bricks` beside `bricks_normal`. So is a file that stands alone.

        Returns:
            Map of each file, `None` where nothing tells it.
        """
        kinds = {path: cls.of(path, names=names) for path in paths}
        spelled = {path: tuple(map(str.casefold, words(path.stem))) for path in kinds}
        match tuple(path for path, kind in kinds.items() if kind is None):
            case (lone,) if cls.BASE_COLOR not in kinds.values() and all(name[: len(spelled[lone])] == spelled[lone] for name in spelled.values()):
                return kinds | {lone: cls.BASE_COLOR}
            case _:
                return kinds

    @property
    def lanes(self) -> Mapping[int, "MapKind"]:
        """Surface properties by zero-based channel index in a packed map."""
        match self:
            case MapKind.OCCLUSION_ROUGHNESS_METALLIC:
                return {0: MapKind.OCCLUSION, 1: MapKind.ROUGHNESS, 2: MapKind.METALLIC}
            case MapKind.ROUGHNESS_METALLIC_OCCLUSION:
                return {0: MapKind.ROUGHNESS, 1: MapKind.METALLIC, 2: MapKind.OCCLUSION}
            case MapKind.METALLIC_ROUGHNESS_OCCLUSION:
                return {0: MapKind.METALLIC, 1: MapKind.ROUGHNESS, 2: MapKind.OCCLUSION}
            case MapKind.MASK:
                return {0: MapKind.METALLIC, 1: MapKind.OCCLUSION, 3: MapKind.GLOSS}
            case _:
                return {}


class Area(msgspec.Struct, frozen=True):
    """Rectangle of a surface in meters from its top left."""

    left: float
    top: float
    width: float
    height: float


class HeightRange(msgspec.Struct, frozen=True):
    """What the height map of a set stands for.

    - `depth`: Meters its full range spans, 0 where nothing states or measures it
    - `level`: Value from 0 to 1 that all but the highest 2 texels in 1,000 lie under
    - `agreement`: Correlation of its slopes with those of the normal map, near 0 for heights made up from the color, `None` without a normal map
    """

    depth: float
    level: float
    agreement: float | None = None


class TextureSet(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Files that each hold one map, or one packed set of maps, of the same rectangle of a surface.

    - `extents`: Columns and rows of each file
    - `size`: Meters the surface spans across and down
    - `unmatched`: Files whose names tell no role
    """

    files: Mapping[MapKind, Path]
    extents: Mapping[MapKind, tuple[int, int]]
    size: tuple[float, float] | None = None
    unmatched: tuple[Path, ...] = ()

    @classmethod
    def read(cls, paths: Iterable[Path], /, *, size: tuple[float, float] | None = None, names: Mapping[MapKind, tuple[str, ...]] = MappingProxyType({})) -> Outcome[Self]:
        """Sorts files by the role their names tell, `names` adding words to it. A single file that tells none is the color, alone or beside names that go on from its own."""
        kinds = MapKind.of_files(paths, names=names)
        files = dict(sorted({kind: path for path, kind in reversed(kinds.items()) if kind is not None}.items()))
        taken = frozenset(files.values())
        unmatched = tuple(path for path in kinds if path not in taken)

        def measured(kind: MapKind, path: Path, /) -> Outcome[tuple[MapKind, tuple[int, int]]]:
            return opened(path, lambda image: Ok((kind, (image.spec().width, image.spec().height))))

        if not files:
            return Error(Fault.of(Reason.ABSENT, unmatched, member="texture maps"))
        return accumulated(starmap(measured, files.items())).map(lambda extents: cls(files=files, extents=dict(extents), size=size, unmatched=unmatched))

    # --- [WINDOWS]

    @cached_property
    def native(self) -> tuple[int, int]:
        """Columns and rows of the least detailed file, the density every other file reaches."""
        columns, rows = zip(*self.extents.values(), strict=True)
        return min(columns), min(rows)

    @property
    def texel(self) -> float | None:
        """Meters between the texels of the least detailed file, the wider of the two directions."""
        return None if self.size is None else max(meters / texels for meters, texels in zip(self.size, self.native, strict=True))

    def window(self, area: Area | Window | None = None, kind: MapKind | None = None, /) -> Window:
        """Texels of the least detailed file nearest to an area, or the same rectangle of another file. A window counts those texels itself and needs no size."""
        match area, self.size:
            case Window(left, top, width, height), _:
                across, down = (_snapped(*span, texels, texels) for span, texels in zip(((left, width), (top, height)), self.native, strict=True))
            case Area(left, top, width, height), (float() | int(), float() | int()) as size:
                across, down = (_snapped(*span, texels, meters) for span, texels, meters in zip(((left, width), (top, height)), self.native, size, strict=True))
            case _:
                across, down = ((0, texels) for texels in self.native)
        if kind is not None:
            across, down = (tuple(round(edge * texels / native) for edge in span) for span, native, texels in zip((across, down), self.native, self.extents[kind], strict=True))
        return Window(across[0], down[0], max(1, across[1]), max(1, down[1]))

    def covered(self, area: Area | Window | None = None, /) -> tuple[float, float] | None:
        """Meters across and down of the texels an area takes."""
        window = self.window(area)
        return None if self.size is None else (window.width * self.size[0] / self.native[0], window.height * self.size[1] / self.native[1])

    def cut(self, areas: Mapping[Path, Area | Window], /, *, texels: int | None = None) -> Outcome[tuple[Self, ...]]:
        """Cuts one area out of every file into each folder, at native density or at most `texels` on the longer side, never enlarged.

        An area in meters takes the nearest texels, and a window names those of the least detailed file.
        Files are read once each and keep their name, pixel type and metadata.

        Returns:
            A set for each folder, its size that of the texels it holds.
        """

        def pieces(kind: MapKind, path: Path, /) -> Outcome[tuple[tuple[Path, tuple[int, int]], ...]]:
            image = OpenImageIO.ImageBuf(str(path))

            def piece(folder: Path, area: Area | Window, /) -> Outcome[tuple[Path, tuple[int, int]]]:
                part = _resized(_cropped(image, self.window(area, kind)), texels)
                target = folder / f"{path.stem}.tif"
                folder.mkdir(parents=True, exist_ok=True)
                return Ok((target, (part.spec().width, part.spec().height))) if part.write(str(target)) else Error(Fault.of(Reason.UNWRITABLE, target, part.geterror() or image.geterror()))

            return completed(starmap(piece, areas.items()))

        def gathered(files: tuple[tuple[tuple[Path, tuple[int, int]], ...], ...], /) -> tuple[Self, ...]:
            rows = tuple(zip(*files, strict=True))
            return tuple(
                msgspec.structs.replace(
                    self,
                    files={kind: path for kind, (path, _) in zip(self.files, row, strict=True)},
                    extents={kind: extent for kind, (_, extent) in zip(self.files, row, strict=True)},
                    size=self.covered(area),
                )
                for row, area in zip(rows, areas.values(), strict=True)
            )

        return completed(starmap(pieces, self.files.items())).map(gathered)

    # --- [PLANES]

    def planes(self, area: Area | Window | None = None, /, *, texels: int | None = None) -> Outcome[Mapping[MapKind, Plane]]:
        """Reads an area of every map on one raster, that of the least detailed file or at most `texels` on the longer side.

        Colors are linear Rec.709. Packed files come apart into the maps they hold, a gloss map becomes
        roughness, and a normal points right, up and out with components from -1 to 1.

        Returns:
            Planes of one shape by the map they hold.
        """
        window = self.window(area)
        scale = 1.0 if texels is None else min(1.0, texels / max(window.width, window.height))
        shape = max(1, round(window.height * scale)), max(1, round(window.width * scale))

        def read(kind: MapKind, path: Path, /) -> Outcome[tuple[MapKind, Plane]]:
            return _decoded(path, color=kind in {MapKind.BASE_COLOR, MapKind.EMISSION}).map(lambda pixels: (kind, _fitted(pixels, self.window(area, kind), shape)))

        def separate(held: tuple[tuple[MapKind, Plane], ...], /) -> Mapping[MapKind, Plane]:
            whole = dict(held)
            packed = {role: plane[..., lane : lane + 1] for kind, plane in whole.items() for lane, role in kind.lanes.items() if lane < plane.shape[-1]}
            maps = packed | {kind: plane for kind, plane in whole.items() if not kind.lanes}
            gloss, turned = maps.pop(MapKind.GLOSS, None), maps.pop(MapKind.NORMAL_DX, None)
            if gloss is not None:
                maps.setdefault(MapKind.ROUGHNESS, 1.0 - gloss[..., :1])
            facing = maps.pop(MapKind.NORMAL, None if turned is None else turned[..., :3] * numpy.array((1.0, -1.0, 1.0), numpy.float32) + numpy.array((0.0, 1.0, 0.0), numpy.float32))
            return maps if facing is None else maps | {MapKind.NORMAL: _unit(facing)}

        return completed(starmap(read, self.files.items())).map(separate)

    def relief(self, area: Area | Window | None = None, /, *, texels: int = 2048) -> Outcome[HeightRange]:
        """Measures what the height map stands for on an area, from the slopes of the normal map over the same meters."""
        span = self.covered(area)
        return self.planes(area, texels=texels).map(lambda maps: _measured(maps, span))

    def maps(
        self, area: Area | Window | None = None, /, *, depth: float | None = None, agreement: float = 0.5, white_luminance: float = 203.0, listing: Listing | None = None
    ) -> Outcome[MaterialMaps]:
        """States the set as surface properties, which every bake, tile and texture set reads.

        - `depth`: Meters the full range of the height map stands for. Left out, the normal map decides, and heights that agree with it less than `agreement` stay out
        - `white_luminance`: Luminance in cd/m² of a white emission texel

        Returns:
            Properties at the density of the least detailed file, with no UV layer as the set stands on its own. An area of it repeats along no edge it was cut at.
        """
        span, part = self.covered(area), self.window(area)
        repeats = (part.height == self.native[1], part.width == self.native[0])

        def stated(maps: Mapping[MapKind, Plane], held: Listing, /) -> MaterialMaps:
            heights = _measured(maps, span)
            meters = depth if depth is not None else heights.depth if (heights.agreement or 0.0) >= agreement else 0.0
            color, metal, emission = (maps.get(kind) for kind in (MapKind.BASE_COLOR, MapKind.METALLIC, MapKind.EMISSION))
            relieved, facing = maps.get(MapKind.DISPLACEMENT, maps.get(MapKind.BUMP)), maps.get(MapKind.NORMAL)
            body = None if color is None else color[..., :3] if color.shape[-1] >= 3 else color[..., :1].repeat(3, axis=-1)
            alpha = maps.get(MapKind.ALPHA, color[..., 3:] if color is not None and color.shape[-1] == 4 else None)
            single = {kind: maps[kind][..., :1] for kind in (MapKind.ROUGHNESS, MapKind.SPECULAR, MapKind.TRANSMISSION, MapKind.OCCLUSION) if kind in maps}
            shape = next(iter(maps.values())).shape[:2]

            def packed(name: str, tint: Plane | None, share: Plane | None, /) -> tuple[tuple[str, Plane], ...]:
                if tint is None and share is None:
                    return ()
                unformed = numpy.broadcast_to(numpy.array(held.channels[name].unformed, numpy.float32), (*shape, 4))
                return ((name, numpy.concatenate((unformed[..., :3] if tint is None else tint, unformed[..., 3:] if share is None else share), axis=-1)),)

            planes = (
                *packed("base_color", body, None),
                *packed("conductor", body, None if metal is None else metal[..., :1]),
                *packed("specular_color", None, single.get(MapKind.SPECULAR)),
                *packed("transmission_color", None, single.get(MapKind.TRANSMISSION)),
                *(packed("emission_color", emission[..., :3], numpy.full((*shape, 1), white_luminance, numpy.float32)) if emission is not None else ()),
                *((name, single[kind]) for name, kind in (("specular_roughness", MapKind.ROUGHNESS), ("visibility", MapKind.OCCLUSION)) if kind in single),
                *((("geometry_opacity", alpha[..., :1]),) if alpha is not None else ()),
                *((("geometry_normal", facing), ("slope", facing[..., :2] * numpy.array((-1.0, 1.0), numpy.float32) / numpy.maximum(facing[..., 2:], 0.05))) if facing is not None else ()),
                *((("height", meters * (relieved[..., :1] - heights.level)),) if relieved is not None and meters > 0.0 else ()),
                (COVERAGE, numpy.ones((*shape, 1), numpy.float32)),
            )
            pitch = None if span is None else max(span[0] / shape[1], span[1] / shape[0])
            return MaterialMaps.of(held, ((name, plane.astype(numpy.float32)) for name, plane in planes), pitch=pitch, repeats=repeats)

        return (packaged_listing() if listing is None else Ok(listing)).bind(lambda held: self.planes(area).map(lambda maps: stated(maps, held)))


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def _map_pattern(alias: str, /) -> re.Pattern[str]:
    return re.compile(rf"(?<![a-z]){'_?'.join(words(alias))}{'(?=(?:_[0-9]{4})?$)' if len(alias) == 1 else '(?![a-z])'}", re.IGNORECASE)


# --- [WINDOWS]


def _snapped(start: float, extent: float, texels: int, meters: float, /) -> tuple[int, int]:
    """First texel and count nearest to a length, kept inside the raster."""
    count = max(1, min(texels, round(texels * extent / meters)))
    return min(max(round(start / meters * texels), 0), texels - count), count


def _cropped(image: OpenImageIO.ImageBuf, window: Window, /) -> OpenImageIO.ImageBuf:
    spec = image.spec()
    left, top = spec.x + window.left, spec.y + window.top
    return OpenImageIO.ImageBufAlgo.cut(image, OpenImageIO.ROI(left, left + window.width, top, top + window.height))


def _resized(image: OpenImageIO.ImageBuf, texels: int | None, /) -> OpenImageIO.ImageBuf:
    spec = image.spec()
    longer = max(spec.width, spec.height)
    if texels is None or longer <= texels:
        return image
    return OpenImageIO.ImageBufAlgo.resize(image, roi=OpenImageIO.ROI(0, max(1, round(spec.width * texels / longer)), 0, max(1, round(spec.height * texels / longer))))


# --- [PLANES]


def _decoded(path: Path, /, *, color: bool) -> Outcome[Plane]:
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("cg-config-latest")
    if not color:
        return read_file(path, config, colorspace=Some(PyOpenColorIO.ROLE_DATA)).map(lambda image: image.pixels)
    options = OpenImageIO.ImageSpec()
    options.attribute("oiio:UnassociatedAlpha", 1)
    return read_file(path, config, options=Some(options)).bind(
        lambda image: space_processor(config, image.colorspace, "lin_rec709").map(lambda cpu: image.transformed(cpu, "lin_rec709", straight=True).pixels)
    )


def _fitted(pixels: Plane, window: Window, shape: tuple[int, int], /) -> Plane:
    part = numpy.ascontiguousarray(pixels[window.top : window.top + window.height, window.left : window.left + window.width])
    if part.shape[:2] == shape:
        return part
    sized = OpenImageIO.ImageBufAlgo.resize(OpenImageIO.ImageBuf(part), roi=OpenImageIO.ROI(0, shape[1], 0, shape[0]))
    return numpy.asarray(sized.get_pixels(OpenImageIO.FLOAT), numpy.float32).reshape(*shape, part.shape[-1])


def _unit(encoded: Plane, /) -> Plane:
    """Decodes a normal map, finding the third component of one that stores two."""
    sideways = 2.0 * encoded[..., :2] - 1.0
    out = 2.0 * encoded[..., 2:3] - 1.0 if encoded.shape[-1] > 2 else numpy.sqrt(numpy.maximum(1.0 - (sideways**2).sum(axis=-1, keepdims=True), 0.0))
    normal = numpy.concatenate((sideways, out), axis=-1)
    return normal / numpy.maximum(numpy.linalg.norm(normal, axis=-1, keepdims=True), numpy.finfo(numpy.float32).tiny)


def _measured(maps: Mapping[MapKind, Plane], span: tuple[float, float] | None, /) -> HeightRange:
    heights, normal = maps.get(MapKind.DISPLACEMENT), maps.get(MapKind.NORMAL)
    if heights is None:
        return HeightRange(depth=0.0, level=1.0)
    level = float(numpy.percentile(heights[..., 0], 99.8))
    rows, columns = heights.shape[:2]
    side = min(rows, columns)
    if normal is None or span is None or side < 2:
        return HeightRange(depth=0.0, level=level)
    depth, agreement = relief(heights[:side, :side, 0], 0.5 * normal[:side, :side, :2] + 0.5, side * span[0] / columns)
    return HeightRange(depth=max(depth, 0.0), level=level, agreement=agreement)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Area", "HeightRange", "MapKind", "TextureSet"]
